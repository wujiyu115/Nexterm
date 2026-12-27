import 'dart:io';
import 'dart:typed_data';

import 'package:smb_connect/smb_connect.dart';

import '../../sftp/services/remote_file_service.dart';
import '../../sftp/services/upload_resume.dart';
export '../../sftp/services/remote_file_service.dart';

/// Service wrapping [SmbConnect] to provide high-level SMB/CIFS file
/// operations that conform to the [RemoteFileService] interface.
class SmbService implements RemoteFileService {
  SmbConnect? _client;

  String? _host;
  String? _shareName;
  String? _username;
  String? _password;
  String? _domain;

  @override
  bool get isConnected => _client != null;

  // ---------------------------------------------------------------------------
  // Connection management
  // ---------------------------------------------------------------------------

  /// Connects to an SMB share on [host]/[shareName].
  ///
  /// This is SMB-specific and NOT part of [RemoteFileService].
  Future<void> connect(
    String host,
    String shareName, {
    int port = 445,
    String? username,
    String? password,
    String? domain,
  }) async {
    _host = host;
    _shareName = shareName;
    _username = username;
    _password = password;
    _domain = domain;

    _client = await SmbConnect.connectAuth(
      host: host,
      username: username ?? '',
      password: password ?? '',
      domain: domain ?? '',
    );
  }

  Future<void> _reconnect() async {
    if (_host == null) {
      throw StateError('SmbService has no stored connection parameters.');
    }
    try {
      _client?.close();
    } catch (_) {}
    _client = await SmbConnect.connectAuth(
      host: _host!,
      username: _username ?? '',
      password: _password ?? '',
      domain: _domain ?? '',
    );
  }

  Future<T> _withReconnect<T>(Future<T> Function() operation) async {
    _requireConnected();
    try {
      return await operation();
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('network name') ||
          msg.contains('NT_STATUS') ||
          msg.contains('StreamSink is closed') ||
          msg.contains('Connection reset') ||
          msg.contains('Broken pipe')) {
        await _reconnect();
        return await operation();
      }
      rethrow;
    }
  }

  @override
  Future<String> homePath() async {
    _requireConnected();
    return '/$_shareName';
  }

  @override
  void disconnect() {
    _client?.close();
    _client = null;
  }

  // ---------------------------------------------------------------------------
  // Directory listing
  // ---------------------------------------------------------------------------

  /// Lists the contents of [path]. Entries are sorted with directories first,
  /// then alphabetically by name. The `.` and `..` entries are omitted by the
  /// underlying [SmbConnect.listFiles] call.
  @override
  Future<List<RemoteFileInfo>> listDirectory(String path) async {
    return _withReconnect(() async {
      final folder = await _client!.file(path);
      final files = await _client!.listFiles(folder);

      final entries = <RemoteFileInfo>[];
      for (final file in files) {
        entries.add(_smbFileToInfo(file));
      }

      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) {
          return a.isDirectory ? -1 : 1;
        }
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });

      return entries;
    });
  }

  // ---------------------------------------------------------------------------
  // File read / write
  // ---------------------------------------------------------------------------

  /// Reads [remotePath] entirely into memory and returns the bytes.
  @override
  Future<Uint8List> readFile(String remotePath) async {
    return _withReconnect(() async {
      final smbFile = await _client!.file(remotePath);
      final raf = await _client!.open(smbFile, mode: FileMode.read);
      try {
        final fileLength = await raf.length();
        if (fileLength == 0) return Uint8List(0);
        return await raf.read(fileLength);
      } finally {
        await raf.close();
      }
    });
  }

  /// Writes [data] to [remotePath], creating or truncating the file.
  @override
  Future<void> writeFile(String remotePath, Uint8List data) async {
    return _withReconnect(() async {
      await _client!.createFile(remotePath);
      final smbFile = await _client!.file(remotePath);
      final sink = await _client!.openWrite(smbFile);
      try {
        sink.add(data);
        await sink.flush();
      } finally {
        await sink.close();
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Transfer: download
  // ---------------------------------------------------------------------------

  /// Downloads [remotePath] to [localPath]. [onProgress] receives
  /// (bytesTransferred, totalBytes) updates.
  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    TransferProgress? onProgress,
  }) async {
    return _withReconnect(() async {
      final smbFile = await _client!.file(remotePath);
      final totalBytes = smbFile.size;

      final stream = await _client!.openRead(smbFile);
      final localFile = File(localPath);
      await localFile.parent.create(recursive: true);
      final sink = localFile.openWrite();
      var transferred = 0;

      try {
        await for (final chunk in stream) {
          sink.add(chunk);
          transferred += chunk.length;
          onProgress?.call(transferred, totalBytes);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Transfer: upload
  // ---------------------------------------------------------------------------

  /// Uploads [localPath] to [remotePath]. [onProgress] receives
  /// (bytesTransferred, totalBytes) updates.
  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath, {
    TransferProgress? onProgress,
  }) async {
    return _withReconnect(() async {
      final localFile = File(localPath);
      final totalBytes = await localFile.length();
      final partPath = await uploadPartPath(localFile, remotePath);

      var partFile = await _client!.file(partPath);
      if (partFile.isDirectory()) {
        throw FileSystemException('Invalid upload part', partPath);
      }
      var offset = partFile.isExists ? partFile.size : 0;
      if (offset > totalBytes) {
        await _client!.delete(partFile);
        partFile = await _client!.file(partPath);
        offset = 0;
      }
      onProgress?.call(offset, totalBytes);

      if (offset < totalBytes || totalBytes == 0) {
        final sink = await _client!.openWrite(partFile, append: offset > 0);
        try {
          await for (final chunk in localFile.openRead(offset)) {
            final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
            sink.add(bytes);
            await sink.flush();
            offset += bytes.length;
            onProgress?.call(offset, totalBytes);
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
      }
      final srcFile = await _client!.file(partPath);
      if (!srcFile.isExists || srcFile.size != totalBytes) {
        throw FileSystemException('Incomplete upload', partPath);
      }
      final target = await _client!.file(remotePath);
      if (target.isDirectory()) {
        throw FileSystemException('Target is a directory', remotePath);
      }
      // smb_connect implements replace by deleting the destination first.
      final backup = target.isExists
          ? await _client!.rename(target, '$partPath.bak')
          : null;
      try {
        await _client!.rename(srcFile, remotePath);
      } catch (_) {
        if (backup != null) await _client!.rename(backup, remotePath);
        rethrow;
      }
      if (backup != null) await _client!.delete(backup);
    });
  }

  // ---------------------------------------------------------------------------
  // Directory / file management
  // ---------------------------------------------------------------------------

  /// Creates the directory at [path].
  @override
  Future<void> mkdir(String path) async {
    return _withReconnect(() async {
      await _client!.createFolder(path);
    });
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    return _withReconnect(() async {
      final srcFile = await _client!.file(oldPath);
      await _client!.rename(srcFile, newPath);
    });
  }

  @override
  Future<void> remove(String path) async {
    return _withReconnect(() async {
      final smbFile = await _client!.file(path);
      await _client!.delete(smbFile);
    });
  }

  /// Recursively deletes [path] and all its contents.
  ///
  /// The underlying [SmbConnect.delete] for directories already recurses, but
  /// this implementation matches the explicit contract by walking children
  /// first.
  @override
  Future<void> removeRecursive(String path) async {
    return _withReconnect(() async {
      final smbFile = await _client!.file(path);
      if (!smbFile.isDirectory()) {
        await _client!.delete(smbFile);
        return;
      }

      final children = await _client!.listFiles(smbFile);
      for (final child in children) {
        await removeRecursive(child.path);
      }

      await _client!.delete(smbFile);
    });
  }

  // ---------------------------------------------------------------------------
  // Permissions & stat
  // ---------------------------------------------------------------------------

  /// No-op: SMB does not support Unix permissions.
  @override
  Future<void> chmod(String path, int permissions) async {
    // SMB/CIFS has no concept of Unix permission bits; silently ignore.
  }

  /// Returns a [RemoteFileInfo] describing [remotePath].
  @override
  Future<RemoteFileInfo> stat(String remotePath) async {
    return _withReconnect(() async {
      final smbFile = await _client!.file(remotePath);
      return _smbFileToInfo(smbFile);
    });
  }

  @override
  Future<void> copyFile(String sourcePath, String destPath) async {
    final data = await readFile(sourcePath);
    await writeFile(destPath, data);
  }

  @override
  Future<void> copyRecursive(String sourcePath, String destPath) async {
    return _withReconnect(() async {
      final srcFile = await _client!.file(sourcePath);
      if (!srcFile.isDirectory()) {
        await copyFile(sourcePath, destPath);
        return;
      }

      await mkdir(destPath);
      final children = await _client!.listFiles(srcFile);
      for (final child in children) {
        final childDst = _joinPath(destPath, child.name);
        await copyRecursive(child.path, childDst);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  void _requireConnected() {
    if (_client == null) {
      throw StateError('SmbService is not connected. Call connect() first.');
    }
  }

  /// Joins a parent directory path with a child name, handling trailing
  /// slashes.
  String _joinPath(String parent, String child) {
    final p = parent.endsWith('/') ? parent : '$parent/';
    return '$p$child';
  }

  /// Converts an [SmbFile] to a [RemoteFileInfo].
  RemoteFileInfo _smbFileToInfo(SmbFile file) {
    DateTime? modified;
    if (file.lastModified > 0) {
      modified = DateTime.fromMillisecondsSinceEpoch(
        file.lastModified,
        isUtc: true,
      );
    }

    return RemoteFileInfo(
      name: file.name,
      path: file.path,
      isDirectory: file.isDirectory(),
      size: file.size,
      modified: modified,
      // SMB has no Unix permission model.
      permissions: null,
      owner: null,
      group: null,
    );
  }

  @override
  bool get supportsReadRange => true;

  @override
  Future<Uint8List> readRange(String remotePath, int offset, int length) async {
    return _withReconnect(() async {
      final smbFile = await _client!.file(remotePath);
      final raf = await _client!.open(smbFile, mode: FileMode.read);
      try {
        await raf.setPosition(offset);
        return await raf.read(length);
      } finally {
        await raf.close();
      }
    });
  }

  @override
  String? videoUrl(String remotePath) {
    if (_host == null) return null;
    final user = Uri.encodeComponent(_username ?? 'guest');
    final pass = Uri.encodeComponent(_password ?? '');
    final path = remotePath.startsWith('/') ? remotePath : '/$remotePath';
    return 'smb://$user:$pass@$_host$path';
  }
}
