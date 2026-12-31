import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Default cap for text copied to the clipboard so huge log folders stay fast.
const int kDefaultLogClipboardMaxBytes = 2 * 1024 * 1024;

/// Returns a timestamped ZIP filename such as `neodesk-logs-20261230-165000.zip`.
String defaultLogsZipFileName([DateTime? now]) {
  final t = now ?? DateTime.now();
  String p2(int n) => n.toString().padLeft(2, '0');
  return 'neodesk-logs-'
      '${t.year}${p2(t.month)}${p2(t.day)}-'
      '${p2(t.hour)}${p2(t.minute)}${p2(t.second)}.zip';
}

/// Lists regular files under [logDir] recursively, newest first.
Future<List<File>> collectLogFiles(Directory logDir) async {
  if (!await logDir.exists()) return const [];
  final entries = <({File file, DateTime modified, String path})>[];
  await for (final entity in logDir.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    try {
      final stat = await entity.stat();
      entries.add((file: entity, modified: stat.modified, path: entity.path));
    } catch (_) {
      // Skip files that disappeared or cannot be statted.
    }
  }
  entries.sort((a, b) {
    final cmp = b.modified.compareTo(a.modified);
    return cmp != 0 ? cmp : a.path.compareTo(b.path);
  });
  return entries.map((e) => e.file).toList(growable: false);
}

String _relativeZipPath(Directory base, File file) {
  var basePath = base.path.replaceAll('\\', '/');
  if (!basePath.endsWith('/')) basePath = '$basePath/';
  var filePath = file.path.replaceAll('\\', '/');
  if (filePath.startsWith(basePath)) {
    return filePath.substring(basePath.length);
  }
  final idx = filePath.lastIndexOf('/');
  return idx >= 0 ? filePath.substring(idx + 1) : filePath;
}

/// Builds a standard ZIP archive containing all readable files in [logDir]
/// plus any [extraEntries] (mapped from archive path to UTF-8 text).
/// Returns `null` when neither yields any content.
Future<Uint8List?> buildLogsZipBytes(
  Directory logDir, {
  Map<String, String> extraEntries = const {},
}) async {
  final files = await collectLogFiles(logDir);
  if (files.isEmpty && extraEntries.isEmpty) return null;

  final writer = _ZipWriter();
  var added = 0;
  for (final file in files) {
    try {
      final data = await file.readAsBytes();
      final stat = await file.stat();
      final name = _relativeZipPath(logDir, file);
      writer.addFile(name, data, modified: stat.modified);
      added++;
    } catch (_) {
      // Skip locked or unreadable files and continue exporting the rest.
    }
  }
  for (final entry in extraEntries.entries) {
    if (entry.value.isEmpty) continue;
    writer.addFile(
      entry.key.replaceAll('\\', '/'),
      Uint8List.fromList(utf8.encode(entry.value)),
    );
    added++;
  }
  if (added == 0) return null;
  return writer.finish();
}

/// Writes a ZIP archive of all readable files in [logDir] (plus any
/// [extraEntries]) to [savePath].
/// Returns `true` when written, `false` when nothing was available to export.
Future<bool> saveLogsToZip(
  Directory logDir,
  String savePath, {
  Map<String, String> extraEntries = const {},
}) async {
  final bytes = await buildLogsZipBytes(logDir, extraEntries: extraEntries);
  if (bytes == null) return false;
  final outFile = File(savePath);
  if (!await outFile.parent.exists()) {
    await outFile.parent.create(recursive: true);
  }
  await outFile.writeAsBytes(bytes, flush: true);
  return true;
}

/// Formats logs from [logDir] (plus any [extraEntries]) into clipboard-ready
/// text, with [extraEntries] first and log files newest first.
///
/// Caps total output to roughly [maxBytes]; when a file exceeds the remaining
/// budget, its tail is kept so the most recent log lines are preserved.
/// Returns `null` when nothing was available to copy.
Future<String?> formatLogsForClipboard(
  Directory logDir, {
  int maxBytes = kDefaultLogClipboardMaxBytes,
  Map<String, String> extraEntries = const {},
}) async {
  final files = await collectLogFiles(logDir);
  if (files.isEmpty && extraEntries.isEmpty) return null;

  final buf = StringBuffer();
  var remaining = maxBytes;
  var added = 0;

  for (final entry in extraEntries.entries) {
    if (entry.value.isEmpty) continue;
    final header = '===== ${entry.key} =====\n';
    if (buf.isNotEmpty) buf.write('\n');
    buf.write(header);
    buf.write(entry.value);
    if (!entry.value.endsWith('\n')) buf.write('\n');
    remaining -= utf8.encode(header).length + utf8.encode(entry.value).length;
    added++;
  }

  for (final file in files) {
    if (remaining <= 0) {
      buf.writeln('... (additional older log files omitted)');
      break;
    }
    try {
      final raw = await file.readAsBytes();
      final name = _relativeZipPath(logDir, file);
      final header = '===== $name =====\n';
      if (buf.isNotEmpty) buf.write('\n');
      buf.write(header);
      remaining -= utf8.encode(header).length;

      String body;
      if (raw.length > remaining && remaining > 0) {
        final slice = raw.sublist(raw.length - remaining);
        body = '... (earlier lines truncated)\n'
            '${utf8.decode(slice, allowMalformed: true)}';
        remaining = 0;
      } else {
        body = utf8.decode(raw, allowMalformed: true);
        remaining -= raw.length;
      }
      buf.write(body);
      if (body.isNotEmpty && !body.endsWith('\n')) {
        buf.write('\n');
      }
      added++;
    } catch (_) {
      // Skip locked or unreadable files.
    }
  }

  return added > 0 ? buf.toString() : null;
}

class _ZipEntryMeta {
  _ZipEntryMeta({
    required this.nameBytes,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.method,
    required this.dosTime,
    required this.dosDate,
    required this.localHeaderOffset,
  });

  final Uint8List nameBytes;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int method;
  final int dosTime;
  final int dosDate;
  final int localHeaderOffset;
}

/// Minimal pure-Dart ZIP writer using `dart:io`'s built-in raw DEFLATE.
class _ZipWriter {
  final BytesBuilder _out = BytesBuilder(copy: false);
  final List<_ZipEntryMeta> _entries = [];
  final ZLibEncoder _deflater = ZLibEncoder(raw: true);

  static const int _utf8Flag = 0x0800;
  static const int _methodStore = 0;
  static const int _methodDeflate = 8;

  static final List<int> _crcTable = List<int>.generate(256, (i) {
    var c = i;
    for (var j = 0; j < 8; j++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    return c;
  });

  static int _crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final b in data) {
      crc = _crcTable[(crc ^ b) & 0xFF] ^ (crc >>> 8);
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static (int time, int date) _toDosDateTime(DateTime dt) {
    final local = dt.toLocal();
    final year = local.year < 1980 ? 1980 : (local.year > 2107 ? 2107 : local.year);
    final dosTime = ((local.hour & 0x1F) << 11) |
        ((local.minute & 0x3F) << 5) |
        ((local.second ~/ 2) & 0x1F);
    final dosDate = (((year - 1980) & 0x7F) << 9) |
        ((local.month & 0x0F) << 5) |
        (local.day & 0x1F);
    return (dosTime, dosDate);
  }

  static Uint8List _u16(int v) =>
      Uint8List(2)..buffer.asByteData().setUint16(0, v & 0xFFFF, Endian.little);

  static Uint8List _u32(int v) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, v & 0xFFFFFFFF, Endian.little);

  void addFile(String name, Uint8List data, {DateTime? modified}) {
    final nameBytes = Uint8List.fromList(utf8.encode(name));
    final crc = _crc32(data);
    final (dosTime, dosDate) = _toDosDateTime(modified ?? DateTime.now());

    int method = _methodStore;
    Uint8List payload = data;
    if (data.isNotEmpty) {
      final deflated = Uint8List.fromList(_deflater.convert(data));
      if (deflated.length < data.length) {
        method = _methodDeflate;
        payload = deflated;
      }
    }

    final offset = _out.length;
    // Local file header
    _out.add(_u32(0x04034B50));
    _out.add(_u16(20)); // version needed to extract (2.0)
    _out.add(_u16(_utf8Flag));
    _out.add(_u16(method));
    _out.add(_u16(dosTime));
    _out.add(_u16(dosDate));
    _out.add(_u32(crc));
    _out.add(_u32(payload.length));
    _out.add(_u32(data.length));
    _out.add(_u16(nameBytes.length));
    _out.add(_u16(0)); // extra field length
    _out.add(nameBytes);
    _out.add(payload);

    _entries.add(_ZipEntryMeta(
      nameBytes: nameBytes,
      crc32: crc,
      compressedSize: payload.length,
      uncompressedSize: data.length,
      method: method,
      dosTime: dosTime,
      dosDate: dosDate,
      localHeaderOffset: offset,
    ));
  }

  Uint8List finish() {
    final cdOffset = _out.length;
    for (final e in _entries) {
      // Central directory file header
      _out.add(_u32(0x02014B50));
      _out.add(_u16(20)); // version made by
      _out.add(_u16(20)); // version needed to extract
      _out.add(_u16(_utf8Flag));
      _out.add(_u16(e.method));
      _out.add(_u16(e.dosTime));
      _out.add(_u16(e.dosDate));
      _out.add(_u32(e.crc32));
      _out.add(_u32(e.compressedSize));
      _out.add(_u32(e.uncompressedSize));
      _out.add(_u16(e.nameBytes.length));
      _out.add(_u16(0)); // extra field length
      _out.add(_u16(0)); // file comment length
      _out.add(_u16(0)); // disk number start
      _out.add(_u16(0)); // internal file attributes
      _out.add(_u32(0)); // external file attributes
      _out.add(_u32(e.localHeaderOffset));
      _out.add(e.nameBytes);
    }
    final cdSize = _out.length - cdOffset;

    // End of central directory record
    _out.add(_u32(0x06054B50));
    _out.add(_u16(0)); // disk number
    _out.add(_u16(0)); // disk with central dir
    _out.add(_u16(_entries.length));
    _out.add(_u16(_entries.length));
    _out.add(_u32(cdSize));
    _out.add(_u32(cdOffset));
    _out.add(_u16(0)); // comment length

    return _out.takeBytes();
  }
}
