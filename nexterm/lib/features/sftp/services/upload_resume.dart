import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// A re-picked file can have a new cache path. Match the complete contents and
/// destination without blocking the UI or retaining the file in memory.
Future<String> uploadPartPath(File localFile, String remotePath) async {
  final slash = remotePath.lastIndexOf('/');
  final dir = remotePath.substring(0, slash + 1);
  final name = remotePath.substring(slash + 1);
  final digest = await Isolate.run(() async {
    final content = await sha256.bind(localFile.openRead()).first;
    return sha256.convert(utf8.encode('$content:$name'));
  });
  return '$dir.$digest.nexterm-part';
}
