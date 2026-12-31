import 'dart:io';

import 'package:flutter_hbb/utils/log_export.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('neodesk_log_export_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('defaultLogsZipFileName formats timestamped zip name', () {
    final name = defaultLogsZipFileName(DateTime(2026, 12, 30, 8, 5, 3));
    expect(name, 'neodesk-logs-20261230-080503.zip');
  });

  test('empty or missing log directory returns null / false', () async {
    final missing = Directory('${tempDir.path}/does_not_exist');
    expect(await collectLogFiles(missing), isEmpty);
    expect(await buildLogsZipBytes(missing), isNull);
    expect(await formatLogsForClipboard(missing), isNull);
    expect(await saveLogsToZip(missing, '${tempDir.path}/out.zip'), isFalse);

    final empty = await Directory('${tempDir.path}/empty').create();
    expect(await collectLogFiles(empty), isEmpty);
    expect(await buildLogsZipBytes(empty), isNull);
    expect(await formatLogsForClipboard(empty), isNull);
  });

  test('saveLogsToZip creates a valid zip archive with nested files', () async {
    final logDir = await Directory('${tempDir.path}/logs').create();
    final subDir = await Directory('${logDir.path}/sub').create();
    final f1 = File('${logDir.path}/neodesk.log');
    final f2 = File('${subDir.path}/session.log');
    final f3 = File('${logDir.path}/empty.log');
    await f1.writeAsString('INFO startup ok\n' * 40);
    await f2.writeAsString('WARN slow frame — æøå\n');
    await f3.writeAsString('');

    final zipPath = '${tempDir.path}/out/neodesk-logs.zip';
    final saved = await saveLogsToZip(logDir, zipPath);
    expect(saved, isTrue);
    expect(await File(zipPath).exists(), isTrue);

    // Verify archive integrity and contents with Python's stdlib zipfile.
    final result = await Process.run('python3', [
      '-c',
      '''
import json, zipfile, sys
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    assert zf.testzip() is None, "CRC check failed"
    names = sorted(zf.namelist())
    data = {n: zf.read(n).decode("utf-8") for n in names}
print(json.dumps(data))
''',
      zipPath,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final out = result.stdout as String;
    expect(out, contains('neodesk.log'));
    expect(out, contains('sub/session.log'));
    expect(out, contains('empty.log'));
    expect(out, contains('INFO startup ok'));
    expect(out, contains('WARN slow frame'));
  });

  test('formatLogsForClipboard orders newest first and truncates keeping tail',
      () async {
    final logDir = await Directory('${tempDir.path}/logs').create();
    final older = File('${logDir.path}/older.log');
    final newer = File('${logDir.path}/newer.log');
    await older.writeAsString('OLD_LINE\n');
    await older.setLastModified(DateTime(2026, 1, 1, 10, 0, 0));
    await newer.writeAsString('NEW_LINE\n');
    await newer.setLastModified(DateTime(2026, 1, 2, 10, 0, 0));

    final text = await formatLogsForClipboard(logDir);
    expect(text, isNotNull);
    expect(text!.indexOf('newer.log'), lessThan(text.indexOf('older.log')));
    expect(text, contains('NEW_LINE'));
    expect(text, contains('OLD_LINE'));

    // Truncation keeps the tail of a large file.
    final bigDir = await Directory('${tempDir.path}/big').create();
    final big = File('${bigDir.path}/big.log');
    await big.writeAsString('HEAD_DATA\n${'x' * 500}\nTAIL_DATA\n');
    final truncated = await formatLogsForClipboard(bigDir, maxBytes: 120);
    expect(truncated, isNotNull);
    expect(truncated, contains('truncated'));
    expect(truncated, contains('TAIL_DATA'));
    expect(truncated, isNot(contains('HEAD_DATA')));
  });

  test('extraEntries includes hwcodec_config.json alongside hwcodec probe logs',
      () async {
    final logDir = await Directory('${tempDir.path}/hwlogs').create();
    final probeDir =
        await Directory('${logDir.path}/check-hwcodec-config').create();
    await File('${probeDir.path}/neodesk.log')
        .writeAsString('INFO probe ok\n');

    final extras = {'hwcodec_config.json': '{"ram_encode":[]}'};
    final clip = await formatLogsForClipboard(logDir, extraEntries: extras);
    expect(clip, isNotNull);
    expect(clip!.indexOf('hwcodec_config.json'),
        lessThan(clip.indexOf('check-hwcodec-config/neodesk.log')));
    expect(clip, contains('{"ram_encode":[]}'));
    expect(clip, contains('INFO probe ok'));

    final zipPath = '${tempDir.path}/hw.zip';
    expect(await saveLogsToZip(logDir, zipPath, extraEntries: extras), isTrue);
    final py = await Process.run('python3', [
      '-c',
      '''
import json, zipfile, sys
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    assert zf.testzip() is None
    print(json.dumps(sorted(zf.namelist())))
''',
      zipPath,
    ]);
    expect(py.exitCode, 0, reason: '${py.stderr}');
    expect(py.stdout, contains('hwcodec_config.json'));
    expect(py.stdout, contains('check-hwcodec-config/neodesk.log'));
  });
}
