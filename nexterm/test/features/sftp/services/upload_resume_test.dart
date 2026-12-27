import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexterm/features/sftp/services/upload_resume.dart';

void main() {
  group('uploadPartPath', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('upload_resume_test');
    });

    tearDown(() async {
      await dir.delete(recursive: true);
    });

    test('is stable for the same content and lives beside the target', () async {
      final file = File('${dir.path}/big.bin');
      await file.writeAsBytes(List.filled(4096, 1));

      final a = await uploadPartPath(file, '/srv/data/big.bin');
      final b = await uploadPartPath(file, '/srv/data/big.bin');

      expect(a, equals(b));
      expect(a, startsWith('/srv/data/.'));
      expect(a, endsWith('.nexterm-part'));
    });

    test('detects edits past the first 64 KiB at the same size', () async {
      final file = File('${dir.path}/big.bin');
      final bytes = List.filled(65537, 1);
      await file.writeAsBytes(bytes);
      final original = await uploadPartPath(file, '/big.bin');
      bytes.last = 2;
      await file.writeAsBytes(bytes);
      expect(await uploadPartPath(file, '/big.bin'), isNot(original));
    });

    test('changes when prefix content or size changes', () async {
      final file = File('${dir.path}/big.bin');
      await file.writeAsBytes(List.filled(4096, 1));
      final original = await uploadPartPath(file, '/big.bin');

      await file.writeAsBytes([2, ...List.filled(4095, 1)]);
      final edited = await uploadPartPath(file, '/big.bin');
      await file.writeAsBytes(List.filled(8192, 1));
      final resized = await uploadPartPath(file, '/big.bin');

      expect(edited, isNot(equals(original)));
      expect(resized, isNot(equals(edited)));
    });

    test('handles empty files and trims long remote names', () async {
      final file = File('${dir.path}/empty');
      await file.writeAsBytes([]);
      final remoteName = '${'a' * 120}.bin';

      final path = await uploadPartPath(file, '/$remoteName');

      expect(path, startsWith('/.'));
      expect(await uploadPartPath(file, '/${remoteName}2'), isNot(path));
      expect(path.length, lessThan(130));
    });
  });
}
