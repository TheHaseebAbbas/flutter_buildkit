import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Writes the files in [folder] into the zip [target], with paths relative to
/// [folder] and the right to run a program kept.
// shortcut: no ZIP64 and no links, add them when a build passes 4 GB or 65535
// files. macOS apps, which do hold links, are zipped with ditto instead.
Future<void> zipFolder(Directory folder, File target) async {
  final files = folder.listSync(recursive: true).whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  if (files.length > 0xffff) {
    throw FileSystemException('Too many files for a zip', folder.path);
  }
  await target.parent.create(recursive: true);
  final out = target.openSync(mode: FileMode.write);
  try {
    final directory = BytesBuilder();
    for (final file in files) {
      final name = utf8.encode(
          p.relative(file.path, from: folder.path).replaceAll(r'\', '/'));
      final data = file.readAsBytesSync();
      final packed = ZLibEncoder(raw: true).convert(data);
      final stat = file.statSync();
      final t = stat.modified;
      final year = t.year < 1980 ? 1980 : t.year;
      final at = out.positionSync();
      // The fields that the local and the central header share.
      final common = ByteData(26)
        ..setUint16(0, 20, Endian.little)
        ..setUint16(2, 0x0800, Endian.little) // UTF-8 names
        ..setUint16(4, 8, Endian.little) // deflate
        ..setUint16(
            6, t.hour << 11 | t.minute << 5 | t.second ~/ 2, Endian.little)
        ..setUint16(8, (year - 1980) << 9 | t.month << 5 | t.day, Endian.little)
        ..setUint32(10, _crc32(data), Endian.little)
        ..setUint32(14, packed.length, Endian.little)
        ..setUint32(18, data.length, Endian.little)
        ..setUint16(22, name.length, Endian.little);
      out
        ..writeFromSync(const [0x50, 0x4b, 3, 4])
        ..writeFromSync(common.buffer.asUint8List())
        ..writeFromSync(name)
        ..writeFromSync(packed);
      final rest = ByteData(14)
        ..setUint32(6, (stat.mode & 0xffff) << 16, Endian.little)
        ..setUint32(10, at, Endian.little);
      directory
        ..add(const [0x50, 0x4b, 1, 2, 20, 3]) // made on Unix: keeps the mode
        ..add(common.buffer.asUint8List())
        ..add(rest.buffer.asUint8List())
        ..add(name);
    }
    final at = out.positionSync();
    final central = directory.takeBytes();
    if (at + central.length > 0xffffffff) {
      throw FileSystemException('Too large for a zip', folder.path);
    }
    final end = ByteData(22)
      ..setUint32(0, 0x06054b50, Endian.little)
      ..setUint16(8, files.length, Endian.little)
      ..setUint16(10, files.length, Endian.little)
      ..setUint32(12, central.length, Endian.little)
      ..setUint32(16, at, Endian.little);
    out
      ..writeFromSync(central)
      ..writeFromSync(end.buffer.asUint8List());
  } finally {
    out.closeSync();
  }
}

final _crcTable = List<int>.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = c.isOdd ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  }
  return c;
});

int _crc32(List<int> data) {
  var c = 0xffffffff;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
  }
  return c ^ 0xffffffff;
}
