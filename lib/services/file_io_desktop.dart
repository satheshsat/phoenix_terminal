import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

Future<String> getExecutableStoragePath(String fileName) async {
  try {
    // If running in test environment or flutter_tester, use project working directory
    if (Platform.environment.containsKey('FLUTTER_TEST') ||
        Platform.resolvedExecutable.contains('flutter_tester')) {
      return '${Directory.current.path}/$fileName';
    }

    // On Desktop (Linux, Windows, macOS), store in the executable's directory
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      final execPath = Platform.resolvedExecutable;
      final execDir = File(execPath).parent.path;
      return '$execDir/$fileName';
    }

    // On Mobile (Android, iOS), the executable directory is sandboxed and read-only,
    // so we use the application documents directory
    final appDocDir = await getApplicationDocumentsDirectory();
    return '${appDocDir.path}/$fileName';
  } catch (e) {
    debugPrint('Error getting executable directory: $e');
    return '${Directory.current.path}/$fileName';
  }
}

Future<String?> readTextFile(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) {
      return await file.readAsString();
    }
  } catch (_) {}
  return null;
}

Future<void> writeTextFile(String path, String content) async {
  try {
    final tmpFile = File('$path.tmp');
    await tmpFile.writeAsString(content, flush: true);
    await tmpFile.rename(path);
  } catch (_) {
    try {
      final file = File(path);
      await file.writeAsString(content, flush: true);
    } catch (_) {}
  }
}

String joinPath(String directoryPath, String fileName) {
  final sep = Platform.pathSeparator;
  if (directoryPath.endsWith(sep) || directoryPath.endsWith('/')) {
    return '$directoryPath$fileName';
  }
  return '$directoryPath$sep$fileName';
}

Future<String?> getDefaultDownloadsDirectory() async {
  try {
    final dir = await getDownloadsDirectory();
    if (dir != null) return dir.path;
  } catch (_) {}
  try {
    final dir = await getApplicationDocumentsDirectory();
    return dir.path;
  } catch (_) {}
  return null;
}

abstract class BinaryFileWriter {
  String get targetPath;
  Future<void> addChunk(Uint8List chunk);
  Future<String> commit();
  Future<void> abort();
}

class _DesktopBinaryFileWriter implements BinaryFileWriter {
  @override
  final String targetPath;
  final File _partFile;
  final IOSink _sink;
  int _unflushedBytes = 0;
  bool _closed = false;

  _DesktopBinaryFileWriter._(this.targetPath, this._partFile, this._sink);

  @override
  Future<void> addChunk(Uint8List chunk) async {
    if (_closed) return;
    _sink.add(chunk);
    _unflushedBytes += chunk.length;
    if (_unflushedBytes >= 256 * 1024) {
      _unflushedBytes = 0;
      await _sink.flush();
    }
  }

  @override
  Future<String> commit() async {
    if (!_closed) {
      _closed = true;
      await _sink.flush();
      await _sink.close();
    }
    if (await _partFile.exists()) {
      await _partFile.rename(targetPath);
    }
    return targetPath;
  }

  @override
  Future<void> abort() async {
    if (!_closed) {
      _closed = true;
      try {
        await _sink.close();
      } catch (_) {}
    }
    try {
      if (await _partFile.exists()) {
        await _partFile.delete();
      }
    } catch (_) {}
  }
}

Future<BinaryFileWriter?> openBinaryFileWriter(
  String directoryPath,
  String fileName,
) async {
  try {
    final dir = Directory(directoryPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final fullPath = joinPath(directoryPath, fileName);
    final partFile = File(
      '$fullPath.${DateTime.now().microsecondsSinceEpoch}.part',
    );
    final sink = partFile.openWrite();
    return _DesktopBinaryFileWriter._(fullPath, partFile, sink);
  } catch (e) {
    debugPrint('Error opening binary file writer: $e');
    return null;
  }
}

Future<String?> writeBinaryFile(
  String directoryPath,
  String fileName,
  Uint8List bytes,
) async {
  try {
    final dir = Directory(directoryPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final fullPath = joinPath(directoryPath, fileName);
    final file = File(fullPath);
    await file.writeAsBytes(bytes, flush: true);
    return fullPath;
  } catch (e) {
    debugPrint('Error writing binary file: $e');
    return null;
  }
}
